local SG = require(game:GetService("ReplicatedStorage").SceneGeneration.SG)
local Attributes = {FlameBrightness=1.3, CandleHeight=0.75}
return {
	Attributes = Attributes,
	Schema = { FlameBrightness = { shape = false }, CandleHeight = { shape = false } },
	OnGenerate = function(parameters, container)
		SG.into(container, function()
			        local A=SG.attributes({FlameBrightness=1.3, CandleHeight=0.75})
			        local s=SG.size(Vector3.new(0.8,1.9,0.8))
			        SG.box(0.45,s.Y*0.5,0.15,SG.pos(0,s.Y*0.25,0.24),"iron")
			        SG.box(0.65,0.12,0.7,SG.pos(0,0.3,0),"iron")
			        SG.box(0.25,A.CandleHeight,0.25,SG.pos(0,0.4+A.CandleHeight/2,-0.08),"wax")
			        local y=0.4+A.CandleHeight+0.16
			        SG.sphere(0.22,SG.pos(0,y,-0.08),"flame")
			        SG.light("point",SG.pos(0,y,-0.08),"flame",12,A.FlameBrightness)

		end, parameters.Attributes, parameters.Size)
	end,
}
