local SG = require(game:GetService("ReplicatedStorage").SceneGeneration.SG)
local DP = require(game:GetService("ReplicatedStorage").SceneGeneration.DP)
local Attributes = {TopThickness=0.3, ScrollCount=3}
return {
	Attributes = Attributes,
	Schema = { TopThickness = { shape = false }, ScrollCount = { shape = false } },
	OnGenerate = function(parameters, container)
		SG.into(container, function()
			        local A=SG.attributes({TopThickness=0.3, ScrollCount=3})
			        local s=SG.size(Vector3.new(10,3.2,3))
			        SG.box(s.X,A.TopThickness,s.Z,SG.pos(0,s.Y-A.TopThickness/2,0),"oak")
			        for _,x in ipairs({-s.X/2+0.4,s.X/2-0.4}) do
			            for _,z in ipairs({-s.Z/2+0.35,s.Z/2-0.35}) do
			                SG.box(0.45,s.Y-A.TopThickness,0.45,SG.pos(x,(s.Y-A.TopThickness)/2,z),"wood")
			            end
			        end
			        SG.box(s.X-0.5,0.2,1.8,SG.pos(0,0.8,0),"wood")
			        SG.box(s.X-0.6,0.55,0.2,SG.pos(0,s.Y-0.6,-s.Z/2+0.15),"wood")
			        for x=-3,3,3 do
			            SG.box(2.6,0.45,0.1,SG.pos(x,s.Y-0.6,-s.Z/2),"oak")
			            SG.sphere(0.15,SG.pos(x,s.Y-0.6,-s.Z/2-0.12),"gold")
			        end
			        for i=1,A.ScrollCount do
			            local x=0.1+(i-1)*0.75
			            SG.box(0.58,0.09,1.1,SG.cframe(x,s.Y+0.06,0.3,0,i*8,0),"cream")
			            SG.box(0.12,0.12,1.12,SG.pos(x,s.Y+0.11,0.3),"red")
			        end
			        local page=SG.box(1.9,0.025,1.45,SG.cframe(-1,s.Y+0.035,-0.5,0,-9,0),"cream")
			        local art=DP.decal("rbxassetid://89713025502908")
			        DP.applyDecalOnFace(page,Vector3.new(0,1,0),art)

		end, parameters.Attributes, parameters.Size)
	end,
}
